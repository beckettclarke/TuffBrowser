import SwiftUI

/// Heights of the bottom bar, from the bottom of the screen.
enum BarMetrics {
    /// The row of buttons, with the same 12 points above and below the +.
    static let height: CGFloat = 64

    /// The row reaches down beside the home indicator: clear of it by a little,
    /// not by the whole of the safe area.
    static func full(safeBottom: CGFloat) -> CGFloat { height + max(0, safeBottom - 22) }

    /// Tucked away: the home indicator's strip, or where there's none, enough to tap.
    static func tucked(safeBottom: CGFloat, scrolling: BarScrolling = .tuck) -> CGFloat {
        switch scrolling {
        case .tuck: max(20, safeBottom)
        case .hide: 0
        case .stay: full(safeBottom: safeBottom)
        }
    }
}

/// The page, the bottom bar under it, and the panels that open over both.
struct RootView: View {
    @Environment(Browser.self) private var browser
    @Environment(\.self) private var environment
    @Environment(\.colorScheme) private var colorScheme
    /// Told whether the status bar's icons should be light, at first and when that changes.
    private let onStatusBarChange: (Bool) -> Void
    @State private var lastStripColor: UIColor?
    @State private var keyboardUp = false
    /// The status bar's height, read where the safe area is still in force (inside the page's own
    /// frame, which reaches over it, the safe area reads as zero).
    @State private var statusBarHeight: CGFloat = 0

    init(onStatusBarChange: @escaping (Bool) -> Void) {
        self.onStatusBarChange = onStatusBarChange
    }

    var body: some View {
        Group {
            if browser.isWide { WideRoot() } else { narrow }
        }
        .overlay(alignment: .bottom) {
            // Over the keyboard; without one on screen, over the bar.
            ZStack {
                if let tab = browser.selectedTab, tab.passwordSuggestions != nil || tab.formSuggestions != nil, !browser.showsTabs, !browser.panelOnScreen {
                    Group {
                        if let logins = tab.passwordSuggestions {
                            LoginBar(tab: tab, suggestions: logins)
                        } else if let forms = tab.formSuggestions {
                            FormBar(tab: tab, suggestions: forms)
                        }
                    }
                        .frame(maxWidth: 560)
                        .padding(.bottom, keyboardUp ? 0 : browser.isWide ? 16 : BarMetrics.height)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .animation(.easeOut(duration: 0.2), value: browser.selectedTab.flatMap { $0.passwordSuggestions?.id ?? $0.formSuggestions?.id })
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardUp = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardUp = false }
        .overlay(alignment: .top) {
            ZStack {
                if let notice = browser.notice {
                    NoticeView(notice: notice).id(notice.id).transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.spring(duration: 0.35, bounce: 0.15), value: browser.notice)
        }
        .overlay {
            if browser.showsWelcome { WelcomeView().transition(.opacity) }
        }
        .sheet(item: Bindable(browser).editedSpace) { draft in
            SpaceEditor(draft: draft).environment(browser)
        }
        .sheet(item: Bindable(browser).siteInfoTab) { tab in
            if let url = tab.url { SiteInfo(tab: tab, url: url) }
        }
        .sheet(isPresented: Bindable(browser).showsSettings, onDismiss: { browser.settingsPath = [] }) { SettingsView().environment(browser) }
        .sheet(isPresented: Bindable(browser).showsArchive) { ArchiveView().environment(browser) }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { statusBarHeight = $0 }
        .onChange(of: browser.selectedTab?.topColor) { _, color in
            if let color { lastStripColor = color }
        }
        .onChange(of: lightStatusBarIcons, initial: true) { _, light in onStatusBarChange(light) }
    }

    /// An iPhone's layout, or a narrow iPad window's.
    private var narrow: some View {
        main
            .overlay {
                TabSwitcherView(browser: browser, statusBarHeight: statusBarHeight)
                    .ignoresSafeArea()
                    .allowsHitTesting(browser.showsTabs)
            }
            .overlay {
                // Over everything, keyboard and all; it hides itself while the bar is down. The page's
                // crop into a card behind the search is its work too.
                BarPanelView(browser: browser, statusBarHeight: statusBarHeight)
                    .ignoresSafeArea()
                    .allowsHitTesting(browser.panelOnScreen)
            }
    }

    /// The page and the bar under it.
    private var main: some View {
        GeometryReader { geometry in
            let safeBottom = geometry.safeAreaInsets.bottom
            VStack(spacing: 0) {
                // The strip under the status bar is laid out as part of the page, not drawn as a
                // background past its edge: while the page is a card behind the search panel, what's
                // past the edge isn't drawn, and the strip went black until the panel had gone.
                statusBarColor
                    .frame(height: statusBarHeight)
                    .animation(.easeOut(duration: 0.2), value: statusBarColor)
                pageAndBar(safeBottom: safeBottom)
            }
            .ignoresSafeArea(edges: .top)
        }
        // The page's own frame reaches the top of the screen, strip and all.
        .ignoresSafeArea(edges: .top)
        // The keyboard (up with the search panel) mustn't shrink the page: the web view would be
        // told its viewport changed and lay the page out again in the middle of the animation.
        .ignoresSafeArea(.keyboard)
    }

    private func pageAndBar(safeBottom: CGFloat) -> some View {
        let full = BarMetrics.full(safeBottom: safeBottom), tucked = BarMetrics.tucked(safeBottom: safeBottom, scrolling: browser.settings.barScrolling)
        return ZStack(alignment: .bottom) {
            PageArea(tab: browser.shownTab, obscuredBottom: browser.barCollapsed ? tucked : full, minimumBottom: tucked, maximumBottom: full, reachAbove: statusBarHeight)
                .ignoresSafeArea(edges: .bottom)

            BottomBar(browser: browser, tuckedHeight: tucked)
                .frame(height: full)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .ignoresSafeArea(edges: .bottom)
        }
    }

    /// Light over the black around the page's card and in the tab view, and over a dark strip.
    private var lightStatusBarIcons: Bool {
        if browser.showsWelcome { return true }
        if browser.isWide, !browser.pageFillsWindow {
            // Over the window's own surface.
            let look = browser.barLook
            if look.style != .unspecified { return look.style == .dark }
            return colorScheme == .dark
        }
        if !browser.isWide, browser.searchShown || browser.showsTabs { return true }
        let color = statusBarColor.resolve(in: environment)
        // Perceived brightness, of the gamma-encoded components.
        return 0.299 * color.red + 0.587 * color.green + 0.114 * color.blue < 0.5
    }

    /// The strip under the status bar takes the colour along the top of the page, so it reads as
    /// part of the page. A tab whose page hasn't been looked at yet keeps the last colour shown,
    /// rather than flashing the plain background until it is.
    private var statusBarColor: Color {
        guard let tab = browser.selectedTab else {
            return switch browser.startBackground {
            case .plain: Color(.systemBackground)
            case .space: Color(browser.chrome)
            case .photo: .black
            }
        }
        if tab.awaitingFirstPaint { return Color(browser.color(of: browser.settings.loadingBackdrop)) }
        if let color = tab.pageColor ?? lastStripColor { return Color(color) }
        return Color(.systemBackground)
    }
}

/// A tab's page, or the start screen when no tab is open.
struct PageArea: View {
    @Environment(Browser.self) private var browser
    let tab: WebTab?
    let obscuredBottom: CGFloat
    let minimumBottom: CGFloat
    let maximumBottom: CGFloat
    /// The strip above it, which the start screen's background fills.
    var reachAbove: CGFloat = 0

    var body: some View {
        if let tab {
            WebContainer(tab: tab, obscuredBottom: obscuredBottom, minimumBottom: minimumBottom, maximumBottom: maximumBottom)
                .overlay {
                    // Over the page, which goes on underneath: WebKit doesn't draw a hidden one.
                    if tab.awaitingFirstPaint {
                        LoadingBackdropView(backdrop: browser.settings.loadingBackdrop, progress: tab.progress)
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.15), value: tab.awaitingFirstPaint)
                .background { TranslationHost(tab: tab).id(tab.id) }
                .overlay(alignment: .bottomTrailing) {
                    ZStack {
                        if let reader = tab.reader {
                            ReaderBar(tab: tab, reader: reader)
                                .padding(.trailing, 14)
                                .padding(.bottom, max(obscuredBottom, 20) + 12)
                                .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .bottomTrailing)))
                        }
                    }
                    .animation(.spring(duration: 0.3), value: tab.reader == nil)
                    .animation(.spring(duration: 0.3), value: obscuredBottom)
                }
                .overlay(alignment: .top) { DebuggerBar(tab: tab).padding(.top, 10) }
                .overlay(alignment: .bottom) { StoreBar(tab: tab).padding(.bottom, max(obscuredBottom, 20) + 12) }
                .overlay {
                    if let failure = tab.failure {
                        LoadFailure(problem: failure, tab: tab)
                    }
                }
        } else {
            StartScreen(reachAbove: reachAbove)
        }
    }
}

/// A line shown for a moment (`Browser.tell`).
private struct NoticeView: View {
    let notice: Notice

    var body: some View {
        Label(notice.text, systemImage: notice.symbol)
            .font(.system(size: 15, weight: .medium))
            .lineLimit(2)
            .padding(.horizontal, 18)
            .frame(minHeight: 46)
            .glassEffect(.regular, in: .capsule)
            .padding(.horizontal, 20)
            .padding(.top, 6)
            .onTapGesture {
                Haptics.tap()
                notice.action?()
            }
            .allowsHitTesting(notice.action != nil)
            .onAppear { UIAccessibility.post(notification: .announcement, argument: notice.text) }
    }
}

/// A page that couldn't be opened: why, and a way to try again.
private struct LoadFailure: View {
    let problem: LoadProblem
    let tab: WebTab

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: problem.insecureURL == nil ? "exclamationmark.icloud" : "lock.open")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(.secondary)
            Text(problem.insecureURL == nil ? "Couldn’t open the page" : "Not a secure connection")
                .font(.title3.weight(.semibold))
            Text(problem.message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            VStack(spacing: 10) {
                Button(tab.canGoBack && problem.insecureURL != nil ? "Go Back" : "Try Again") {
                    Haptics.tap()
                    if problem.insecureURL != nil, tab.canGoBack { tab.dismissFailure() } else { tab.retry() }
                }
                if let url = problem.insecureURL {
                    Button("Continue to Site") {
                        Haptics.tap()
                        tab.continueInsecurely(to: url)
                    }
                }
            }
            .buttonStyle(.glass)
            .padding(.top, 6)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}
