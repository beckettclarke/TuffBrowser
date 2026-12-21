import SwiftUI

/// Heights of the bottom bar, above the home indicator, opened and tucked away.
enum BarMetrics {
    static let height: CGFloat = 52
    static let bottomPadding: CGFloat = 6
    static let collapsedHeight: CGFloat = 26
}

/// The page, the bottom bar under it, and the sheets that open over both.
struct RootView: View {
    @Environment(Browser.self) private var browser
    /// Find was picked in the page menu: shown once the menu has gone, or it would sit under it.
    @State private var findAfterMenu = false

    var body: some View {
        @Bindable var browser = browser
        GeometryReader { geometry in
            let safeBottom = geometry.safeAreaInsets.bottom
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
        .background(statusBarColor.ignoresSafeArea())
        .overlay {
            if let request = browser.search {
                SearchSheet(request: request)
                    .id(request.id)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.3), value: browser.search)
        .animation(.snappy(duration: 0.25), value: browser.barCollapsed)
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

    /// The strip under the status bar takes the page's own colour, so it reads as part of the page.
    private var statusBarColor: Color {
        if let color = browser.selectedTab?.themeColor { return Color(color) }
        return Color(.systemBackground)
    }

    private func showFindIfAsked() {
        guard findAfterMenu else { return }
        findAfterMenu = false
        browser.selectedTab?.loadedWebView?.findInteraction?.presentFindNavigator(showingReplace: false)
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
        .onTapGesture { browser.openSearch(editingCurrent: false) }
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
