import SwiftUI

/// The page menu (^), from the left sketch in mobile/PLAN.md: getting around, what to do with the
/// page, and how this site is shown.
///
/// A panel of Tuff's own, edge to edge at the bottom like the search panel, not a system sheet: iOS 26
/// floats a short sheet as clear glass over the dimmed page, which came out a muddy grey, and glass
/// buttons on it had nothing to stand out from. It's made of the same glass as the search panel
/// (`PanelGlass`); the bar fades out from behind it, or its lower part would be darker (`RootView`).
///
/// Reader, Translate, Pin and the two blocking switches hold their places, dimmed, until the features
/// behind them are built (steps 3, 4 and 10 of the plan): give a tile or switch an action to turn it on.
struct PageMenu: View {
    @Environment(Browser.self) private var browser
    @State private var editing = false
    /// How far the panel has been pulled down.
    @State private var pull: CGFloat = 0
    @GestureState private var pulling = false

    var body: some View {
        ZStack(alignment: .bottom) {
            if browser.showsPageMenu, let tab = browser.selectedTab {
                Color.black.opacity(PanelGlass.pageDim)
                    .ignoresSafeArea()
                    .onTapGesture {
                        Haptics.select()
                        close()
                    }
                    .accessibilityLabel("Close Page Menu")
                    .accessibilityAddTraits(.isButton)
                    .transition(.opacity)
                panel(tab)
                    // Moves as one piece: without it, the zoom's label (a `ViewThatFits`, laid out late)
                    // was drawn where it would end up while the panel slid up to it.
                    .geometryGroup()
                    .offset(y: pull)
                    // Further than the panel is tall, home indicator and all.
                    .transition(.offset(y: 480))
                    // Kept over the dimming while both go away, which SwiftUI otherwise puts on top.
                    .zIndex(1)
                    .onAppear {
                        pull = 0
                        editing = false
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(Self.motion, value: browser.showsPageMenu)
        // On its way down it takes no touches: the bar's buttons under it work at once, and ^ turns it
        // round from wherever it has got to.
        .allowsHitTesting(browser.showsPageMenu)
        .onChange(of: browser.showsPageMenu) { _, shown in
            // Caught on its way down, it's still the same panel: `onAppear` doesn't run for it.
            guard shown else { return }
            withAnimation(Self.motion) {
                pull = 0
                editing = false
            }
        }
        // The tab went away or another took its place (a pop-up): the menu was for the old one.
        .onChange(of: browser.selectedID) { close() }
        .onChange(of: pulling) { _, now in
            // Let go, or taken over by iOS (which ends the gesture without a word).
            if !now, browser.showsPageMenu { withAnimation(.snappy) { pull = 0 } }
        }
    }

    static let motion = Animation.spring(duration: 0.32, bounce: 0)

    private func close() {
        browser.showsPageMenu = false
    }

    private func panel(_ tab: WebTab) -> some View {
        VStack(spacing: 16) {
            NavigationRow(tab: tab, editing: $editing)
            // While the address is edited the keyboard is up, and there's no room for the rest.
            if !editing {
                tiles(tab)
                options(tab)
            }
        }
        .frame(maxWidth: 520)
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        .background {
            PanelGlassBackground()
                .ignoresSafeArea(edges: .bottom)
        }
        .contentShape(Rectangle())
        .highPriorityGesture(pullDown, including: editing ? .subviews : .all)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { close() }
    }

    private var pullDown: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($pulling) { _, state, _ in state = true }
            .onChanged { pull = max(0, $0.translation.height) }
            .onEnded { value in
                guard value.translation.height > 90 || value.predictedEndTranslation.height > 220 else { return }
                Haptics.select()
                close()
            }
    }

    private func tiles(_ tab: WebTab) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ActionTile(title: "Find", symbol: "doc.text.magnifyingglass") {
                close()
                tab.loadedWebView?.findInteraction?.presentFindNavigator(showingReplace: false)
            }
            ActionTile(title: "Reader", symbol: "doc.plaintext")
            ActionTile(title: "Translate", symbol: "translate")
            ActionTile(title: "Pin", symbol: "pin")
            if let url = tab.url {
                ShareLink(item: url) { TileLabel(title: "Share", symbol: "square.and.arrow.up") }
                    .buttonStyle(PressScale())
            }
        }
    }

    private func options(_ tab: WebTab) -> some View {
        Grid(horizontalSpacing: 10, verticalSpacing: 10) {
            GridRow {
                let desktop = SiteOptions.shared.wantsDesktop(tab.url)
                OptionSwitch(title: "Desktop", symbol: "laptopcomputer", on: desktop) {
                    SiteOptions.shared.setDesktop(!desktop, for: tab.url)
                    tab.reloadFromOrigin()
                }
                ZoomControl(tab: tab)
            }
            GridRow {
                OptionSwitch(title: "Adblock", symbol: "shield")
                OptionSwitch(title: "Block Trackers", symbol: "eyeglasses")
            }
        }
    }
}

private extension View {
    /// The menu's buttons: a faint fill, no edge.
    func menuControl(in shape: some Shape) -> some View {
        background(Color.primary.opacity(0.1), in: shape).contentShape(shape)
    }
}

private let controlShape = RoundedRectangle(cornerRadius: 18, style: .continuous)

/// Back, forward, the page, copy its link, reload. Tapping the page makes the row its address, all
/// of it selected, to edit or replace (the search panel always starts empty, for a new tab).
private struct NavigationRow: View {
    @Environment(Browser.self) private var browser
    let tab: WebTab
    @Binding var editing: Bool
    @State private var address = ""
    @State private var selection: TextSelection?
    /// Counts the copies: each shows a tick for a moment.
    @State private var copies = 0
    @State private var justCopied = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 0) {
            if editing {
                addressField
            } else {
                roundButton("chevron.left", label: "Back", enabled: tab.canGoBack) { tab.loadedWebView?.goBack() }
                roundButton("chevron.right", label: "Forward", enabled: tab.canGoForward) { tab.loadedWebView?.goForward() }
                Button(action: startEditing) { pageLabel }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Address, \(tab.url?.absoluteString ?? "")")
                    .accessibilityHint("Edit")
                roundButton(justCopied ? "checkmark" : "link", label: "Copy Link", enabled: tab.url != nil,
                            haptic: Haptics.success, action: copyLink)
                    .contentTransition(.symbolEffect(.replace))
                roundButton(tab.isLoading ? "xmark" : "arrow.clockwise", label: tab.isLoading ? "Stop" : "Reload", enabled: true) {
                    tab.reloadOrStop()
                }
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 50)
        .menuControl(in: Capsule())
        .animation(.snappy(duration: 0.2), value: editing)
        .task(id: copies) {
            guard copies > 0 else { return }
            justCopied = true
            try? await Task.sleep(for: .seconds(1.2))
            if !Task.isCancelled { justCopied = false }
        }
    }

    /// The search on a results page, the site anywhere else.
    private var pageLabel: some View {
        HStack(spacing: 5) {
            if tab.isSecure {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(PanelInk.icon)
            }
            Text(tab.url.map { SuggestionList.searchQuery(in: $0) ?? $0.displayHost } ?? tab.displayTitle)
                .font(.system(size: 16, weight: .medium))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
    }

    private func copyLink() {
        UIPasteboard.general.url = tab.url
        copies += 1
    }

    private var addressField: some View {
        HStack(spacing: 8) {
            TextField("Search or enter address", text: $address, selection: $selection)
                .focused($focused)
                .keyboardType(.webSearch)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .onSubmit {
                    if !browser.go(to: address, in: tab) { stopEditing() }
                }
                .font(.system(size: 16))
                .padding(.leading, 14)
            roundButton("xmark", label: "Cancel", enabled: true, action: stopEditing)
        }
        // Focused once it's on screen; losing focus (the keyboard dismissed) ends the edit.
        .onAppear { focused = true }
        .onChange(of: focused) { _, now in
            // Not while the menu is closing: the rest of it would come back on the way down.
            if !now, browser.showsPageMenu { stopEditing() }
        }
    }

    private func startEditing() {
        Haptics.tap()
        address = tab.url?.absoluteString ?? ""
        selection = TextSelection(range: address.startIndex..<address.endIndex)
        editing = true
    }

    private func stopEditing() {
        focused = false
        editing = false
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
    var action: (() -> Void)?

    var body: some View {
        Button {
            Haptics.tap()
            action?()
        } label: {
            TileLabel(title: title, symbol: symbol)
        }
        .buttonStyle(PressScale())
        .modifier(ComingSoon(active: action == nil))
    }
}

private struct TileLabel: View {
    let title: String
    let symbol: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .medium))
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
                    .foregroundStyle(on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(PanelInk.typed))
                    .contentTransition(.symbolEffect(.replace))
            }
            .padding(.horizontal, 10)
            .frame(height: 50)
            .menuControl(in: controlShape)
        }
        .buttonStyle(PressScale(scale: 0.97))
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(on ? "On" : "Off")
        .modifier(ComingSoon(active: action == nil))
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

    func body(content: Content) -> some View {
        content
            .disabled(active)
            .opacity(active ? 0.35 : 1)
            .accessibilityHint(active ? "Coming soon" : "")
    }
}

/// This site's zoom, a step at a time (remembered per site).
private struct ZoomControl: View {
    let tab: WebTab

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
            .frame(maxWidth: .infinity)
            Divider().frame(height: 24)
            step("minus", zoomIn: false)
            Divider().frame(height: 24)
            step("plus", zoomIn: true)
        }
        .frame(height: 50)
        .menuControl(in: controlShape)
    }

    private var percent: some View {
        Text(SiteOptions.shared.zoom(for: tab.url), format: .percent.precision(.fractionLength(0)))
            .monospacedDigit()
            .lineLimit(1)
    }

    private func step(_ symbol: String, zoomIn: Bool) -> some View {
        Button {
            Haptics.select()
            _ = SiteOptions.shared.stepZoom(for: tab.url, in: zoomIn)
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
