import SwiftUI
import WebKit

/// How a wide window lists its tabs (Settings).
enum TabLayout: String, Codable, CaseIterable, Identifiable {
    case sidebar, horizontal
    var id: String { rawValue }
    var title: String { self == .sidebar ? "Sidebar" : "Horizontal" }
}

/// A wide window (an iPad's, unless it's a narrow one): laid out like the Mac app. The page is a card, with the
/// tabs in a sidebar beside it or in a strip above, and the command bar comes over both.
struct WideRoot: View {
    @Environment(Browser.self) private var browser

    static let margin: CGFloat = 8
    private static let sidebarWidth: CGFloat = 280

    var body: some View {
        let settings = browser.settings, look = browser.barLook
        let hasSidebar = settings.tabLayout == .sidebar, showsSidebar = hasSidebar && settings.showsSidebar
        HStack(spacing: 0) {
            if showsSidebar {
                WideSidebar()
                    .frame(width: Self.sidebarWidth)
                    .chromeStyle(look)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    if !hasSidebar { TabStrip() }
                    if !showsSidebar { WideToolbar(hasSidebar: hasSidebar) }
                    if !hasSidebar, settings.showsBookmarksBar { BookmarksBar() }
                }
                .chromeStyle(look)
                PageCard()
                    .padding(.leading, showsSidebar ? 0 : Self.margin)
                    .padding(.trailing, Self.margin)
                    .padding(.top, showsSidebar ? Self.margin : 2)
                    .padding(.bottom, Self.margin)
                    .ignoresSafeArea(edges: .bottom)
            }
        }
        .background { ChromeBackground(look: look).ignoresSafeArea() }
        .animation(.snappy(duration: 0.28), value: showsSidebar)
        // The page makes room for the keyboard itself.
        .ignoresSafeArea(.keyboard)
        .overlay { CommandBar() }
    }
}

private extension View {
    /// Light or dark to suit what's behind it (the Seamless style takes the page's colour).
    @ViewBuilder
    func chromeStyle(_ look: BarLook) -> some View {
        switch look.style {
        case .dark: environment(\.colorScheme, .dark)
        case .light: environment(\.colorScheme, .light)
        default: self
        }
    }
}

/// Around the page: what the narrow layout's bar is made of, but there's no page behind it to show through.
private struct ChromeBackground: View {
    @Environment(Browser.self) private var browser
    let look: BarLook

    var body: some View {
        let fill = look.fill ?? (browser.isIncognito ? UIColor(white: 0.12, alpha: 1) : browser.space.surface)
        Color(fill)
            .overlay {
                if look.fill == nil {
                    LinearGradient(colors: [Color(look.wash).opacity(0), Color(look.wash).opacity(PanelGlass.wash)], startPoint: .top, endPoint: .bottom)
                }
            }
            .animation(.easeOut(duration: 0.2), value: fill)
    }
}

private struct PageCard: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        PageArea(obscuredBottom: 0, minimumBottom: 0, maximumBottom: 0)
            .clipShape(shape)
            // Of the shape, not of the page: that would be worked out from its pixels in every frame.
            .background { shape.fill(Color(.systemBackground)).shadow(color: .black.opacity(0.14), radius: 6, y: 1) }
    }
}

/// A button on the window's own surface.
struct ChromeButton: View {
    let symbol: String
    let label: String
    var enabled = true
    let action: () -> Void

    static let size: CGFloat = 38

    var body: some View {
        Button {
            Haptics.tap()
            action()
        } label: { ChromeIcon(symbol: symbol) }
            .buttonStyle(PressScale())
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.3)
            .accessibilityLabel(label)
    }
}

struct ChromeIcon: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(PanelInk.icon)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: ChromeButton.size, height: ChromeButton.size)
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
            .hoverEffect(.highlight)
    }
}

/// Back, forward and reload. Touching and holding the first two lists the pages that way.
struct NavigationButtons: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        let tab = browser.selectedTab
        HStack(spacing: 0) {
            step("chevron.left", "Back", tab?.canGoBack == true ? tab : nil, pages: { $0.backList.reversed() }) { $0.goBack() }
            step("chevron.right", "Forward", tab?.canGoForward == true ? tab : nil, pages: \.forwardList) { $0.goForward() }
            ChromeButton(symbol: tab?.isLoading == true ? "xmark" : "arrow.clockwise", label: tab?.isLoading == true ? "Stop" : "Reload",
                         enabled: tab?.url != nil) { tab?.reloadOrStop() }
        }
    }

    private func step(_ symbol: String, _ label: String, _ tab: WebTab?, pages: @escaping (WKBackForwardList) -> [WKBackForwardListItem],
                      go: @escaping (WKWebView) -> Void) -> some View {
        Menu {
            if let view = tab?.loadedWebView {
                ForEach(pages(view.backForwardList).prefix(12), id: \.self) { item in
                    Button(item.title.flatMap { $0.isEmpty ? nil : $0 } ?? item.url.displayHost) { view.go(to: item) }
                }
            }
        } label: { ChromeIcon(symbol: symbol) } primaryAction: {
            Haptics.tap()
            if let view = tab?.loadedWebView { go(view) }
        }
        .buttonStyle(PressScale())
        .disabled(tab == nil)
        .opacity(tab == nil ? 0.3 : 1)
        .accessibilityLabel(label)
    }
}

/// The page's address: tapping it opens the command bar on it. At its ends, what's known of the site and the page's menu.
struct AddressPill: View {
    @Environment(Browser.self) private var browser
    var centred = false

    static let height: CGFloat = 40

    var body: some View {
        let tab = browser.selectedTab, shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        HStack(spacing: 0) {
            if let tab, let url = tab.url, url.scheme?.hasPrefix("http") == true {
                Button {
                    Haptics.tap()
                    browser.siteInfoTab = tab
                } label: {
                    Image(systemName: tab.isSecure ? "lock.fill" : "lock.open.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(tab.isSecure ? AnyShapeStyle(PanelInk.typed) : AnyShapeStyle(.orange))
                        .frame(width: 36, height: Self.height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScale())
                .accessibilityLabel(tab.isSecure ? "Secure. Site information" : "Not secure. Site information")
            } else {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(PanelInk.typed)
                    .frame(width: 36)
                    .accessibilityHidden(true)
            }
            Button {
                Haptics.tap()
                if tab?.url == nil { browser.openSearch() } else { browser.editAddress() }
            } label: {
                Text(tab?.url.map { SuggestionList.searchQuery(in: $0) ?? $0.displayHost } ?? "Search or enter address")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(tab?.url == nil ? PanelInk.typed : .primary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: centred ? .center : .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Address, \(tab?.url?.absoluteString ?? "empty")")
            .accessibilityHint("Edit")
            if tab?.url != nil { PageMenuButton() }
        }
        .frame(height: Self.height)
        .background(Color.primary.opacity(0.07), in: shape)
        .overlay(alignment: .bottomLeading) {
            if let tab, tab.isLoading {
                GeometryReader { geometry in
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: geometry.size.width * tab.progress, height: 2)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .animation(.easeOut(duration: 0.2), value: tab.progress)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .clipShape(shape)
        .animation(.easeOut(duration: 0.2), value: tab?.isLoading)
    }
}

/// The page menu, as a card under its button.
private struct PageMenuButton: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        Button {
            Haptics.tap()
            browser.openPageMenu()
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(PanelInk.icon)
                .frame(width: 40, height: AddressPill.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressScale())
        .accessibilityLabel("Page Menu")
        .popover(isPresented: Binding { browser.showsPageMenu } set: { if !$0, browser.showsPageMenu { browser.closePanel() } }) {
            PageMenuBody()
                .padding(16)
                .frame(width: 390)
                .environment(browser)
                .presentationCompactAdaptation(.popover)
        }
    }
}

/// Over the page when there's no sidebar beside it.
private struct WideToolbar: View {
    @Environment(Browser.self) private var browser
    /// It's only put away.
    let hasSidebar: Bool

    var body: some View {
        HStack(spacing: 6) {
            if hasSidebar { SidebarButton() }
            NavigationButtons()
            Spacer(minLength: 0)
            AddressPill(centred: true)
                .frame(maxWidth: 680)
                .layoutPriority(1)
            Spacer(minLength: 0)
            if !hasSidebar { BookmarkStar() }
            ChromeButton(symbol: "plus", label: "New Tab") { browser.openSearch() }
            MoreButton()
        }
        .padding(.horizontal, WideRoot.margin)
        .modifier(BesideWindowControls(applies: hasSidebar))
        .frame(height: 52)
    }
}

/// The window's own buttons are in its corner, when it isn't the whole screen.
struct BesideWindowControls: ViewModifier {
    var applies = true

    func body(content: Content) -> some View {
        if applies { content.containerCornerOffset(.leading, sizeToFit: true) } else { content }
    }
}

struct SidebarButton: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        ChromeButton(symbol: "sidebar.leading", label: browser.settings.showsSidebar ? "Hide Sidebar" : "Show Sidebar") {
            browser.settings.showsSidebar.toggle()
        }
    }
}

private struct BookmarkStar: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        let tab = browser.selectedTab, bookmarked = tab.flatMap(browser.bookmark(of:)) != nil
        ChromeButton(symbol: bookmarked ? "star.fill" : "star", label: bookmarked ? "Edit Bookmark" : "Bookmark This Page",
                     enabled: tab?.url != nil && tab?.isPrivate == false) {
            AppCommand.bookmark.run(in: browser)
        }
    }
}

struct MoreButton: View {
    var body: some View {
        Menu { MoreMenuItems() } label: { ChromeIcon(symbol: "ellipsis") }
            .buttonStyle(PressScale())
            .accessibilityLabel("More")
    }
}
