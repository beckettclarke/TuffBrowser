import SwiftUI

/// Heights of the bottom bar, above the home indicator, opened and tucked away.
enum BarMetrics {
    static let height: CGFloat = 50
    static let bottomPadding: CGFloat = 2
    static let collapsedHeight: CGFloat = 26
}

/// The page, the bottom bar under it, and the sheets that open over both.
struct RootView: View {
    @Environment(Browser.self) private var browser
    /// Find was picked in the page menu: shown once the menu has gone, or it would sit under it.
    @State private var findAfterMenu = false
    @State private var lastStripColor: UIColor?
    /// The status bar's height, read where the safe area is still in force (inside the page's own
    /// frame, which reaches over it, the safe area reads as zero).
    @State private var statusBarHeight: CGFloat = 0

    var body: some View {
        @Bindable var browser = browser
        let searching = browser.searchShown
        ZStack {
            Self.backdrop.ignoresSafeArea()
            // While the search panel is open, the page shrinks into a card behind it, as a sheet's
            // presenter does. Its corners are covered, not masked: a mask over the web view would
            // cost an offscreen pass in every frame the page draws.
            main
                .overlay {
                    Color.black.opacity(searching ? 0.12 : 0)
                        .overlay {
                            CornerCover(radius: 38)
                                .fill(Self.backdrop, style: FillStyle(eoFill: true))
                        }
                        .opacity(searching ? 1 : 0)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
                .scaleEffect(searching ? 0.94 : 1, anchor: .bottom)
        }
        .overlay {
            // It animates itself in and out (`Browser.searchShown`), so no transition.
            if let request = browser.search {
                SearchSheet()
                    .id(request.id)
            }
        }
        .animation(.snappy(duration: 0.25), value: browser.barCollapsed)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { statusBarHeight = $0 }
        .onChange(of: browser.selectedTab?.topColor) { _, color in
            if let color { lastStripColor = color }
        }
        .sheet(isPresented: $browser.showsPageMenu, onDismiss: showFindIfAsked) {
            PageMenu(onFind: {
                findAfterMenu = true
                browser.showsPageMenu = false
            })
        }
        .fullScreenCover(isPresented: $browser.showsTabs) {
            TabGrid()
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
        ZStack(alignment: .bottom) {
            PageArea(
                obscuredBottom: (browser.barCollapsed ? BarMetrics.collapsedHeight : BarMetrics.height + BarMetrics.bottomPadding) + safeBottom,
                minimumBottom: BarMetrics.collapsedHeight + safeBottom,
                maximumBottom: BarMetrics.height + BarMetrics.bottomPadding + safeBottom
            )
            .ignoresSafeArea(edges: .bottom)

            BottomBar()
                .ignoresSafeArea(.keyboard)
        }
    }

    /// Behind the page while it's a card: black in dark mode, grey in light, so the status bar
    /// stays readable either way.
    private static let backdrop = Color(UIColor { $0.userInterfaceStyle == .dark ? .black : .systemGray4 })

    /// The strip under the status bar takes the colour along the top of the page, so it reads as
    /// part of the page. A tab whose page hasn't been looked at yet keeps the last colour shown,
    /// rather than flashing the plain background until it is.
    private var statusBarColor: Color {
        if let color = browser.selectedTab?.topColor ?? lastStripColor { return Color(color) }
        return Color(.systemBackground)
    }

    private func showFindIfAsked() {
        guard findAfterMenu else { return }
        findAfterMenu = false
        browser.selectedTab?.loadedWebView?.findInteraction?.presentFindNavigator(showingReplace: false)
    }
}

/// A rectangle with a rounded one cut out of it (filled even-odd): covers a card's corners.
private struct CornerCover: Shape {
    var radius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        path.addRoundedRect(in: rect, cornerSize: CGSize(width: radius, height: radius), style: .continuous)
        return path
    }
}

/// The showing tab's page, or the start screen when no tab is open.
private struct PageArea: View {
    @Environment(Browser.self) private var browser
    let obscuredBottom: CGFloat
    let minimumBottom: CGFloat
    let maximumBottom: CGFloat

    var body: some View {
        if let tab = browser.selectedTab {
            WebContainer(tab: tab, obscuredBottom: obscuredBottom, minimumBottom: minimumBottom, maximumBottom: maximumBottom)
                .overlay {
                    if let failure = tab.failure {
                        LoadFailure(message: failure) { tab.reloadOrStop() }
                    }
                }
        } else {
            StartScreen()
        }
    }
}

/// Shown when no tab is open.
private struct StartScreen: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(.tertiary)
            Text("Search or enter an address")
                .font(.headline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .contentShape(Rectangle())
        .onTapGesture { browser.openSearch() }
    }
}

/// A page that couldn't be opened: why, and a way to try again.
private struct LoadFailure: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.icloud")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(.secondary)
            Text("Couldn’t open the page")
                .font(.title3.weight(.semibold))
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Try Again", action: retry)
                .buttonStyle(.glass)
                .padding(.top, 6)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}
