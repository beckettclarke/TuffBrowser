import SwiftUI
import WebKit

// MARK: - State

/// Peek: a link opened in a card over the page (shift-click, or "Open Link in Peek"), for a quick
/// look without leaving the tab. Esc closes it; it can go on to a tab or to split view, keeping
/// its page and history. The peeked tab isn't in any space until then, so the sidebar, session
/// and extensions don't see it.
extension BrowserState {
    func peek(_ url: URL, from opener: Tab? = nil) {
        let target = AppSettings.shared.mods.stripTrackingParams ? TrackingParameters.cleaned(url) : url
        if let current = peekTab {
            current.webView?.load(URLRequest(url: target))
            return
        }
        let tab = Tab(url: target)
        tab.browser = self
        tab.openerTab = opener
        tab.wake()
        animate(Motion.snappy) { peekTab = tab }
        focusWebView()
    }

    /// A page that wants a window of its own (`window.open`, a sign-in pop-up) in a web app,
    /// which has no tabs: it opens in the card, as WebKit's new web view, so it keeps its opener.
    func peekPopup(configuration: WKWebViewConfiguration, from opener: Tab?) -> Tab {
        if let current = peekTab {
            peekTab = nil
            current.tearDown()
        }
        let tab = Tab(url: nil)
        tab.browser = self
        tab.openerTab = opener
        tab.wake(configuration: configuration, opener: opener)
        animate(Motion.snappy) { peekTab = tab }
        return tab
    }

    /// Closes the card and throws its page away.
    func closePeek() {
        guard let tab = peekTab else { return }
        animate(Motion.quick) { peekTab = nil }
        // After the card has faded, so the page doesn't blank out under it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { tab.tearDown() }
        focusWebView()
    }

    /// Keeps the peeked page as a tab after the current one, and shows it (or puts it in split
    /// view beside the current tab).
    func openPeekAsTab(split: Bool = false) {
        guard let tab = peekTab else { return }
        // A web app has no tabs: the page goes on in Tuff.
        if WebAppMode.isActive {
            if let url = tab.url { WebAppMode.openInBrowser([url]) }
            closePeek()
            return
        }
        let space = currentSpace
        let anchor = selectedTab
        // Out of the card's host first: moved straight from one host to the other, WebKit kept
        // drawing the page at the card's size.
        tab.webView?.removeFromSuperview()
        animate {
            peekTab = nil
            if let anchor,
               let folder = space.tabFolders.first(where: { $0.tabs.contains { $0 === anchor } }),
               let i = folder.tabs.firstIndex(where: { $0 === anchor }) {
                folder.tabs.insert(tab, at: min(i + 1, folder.tabs.count))
            } else {
                let index = anchor.flatMap { space.tabIndex(of: $0.id) }.map { $0 + 1 }
                    ?? (AppSettings.shared.tabs.newTabPosition == .top ? 0 : space.tabItems.count)
                space.insertTab(tab, at: index)
            }
            ext?.didOpen(tab)
            if split, canSplit(with: tab) { self.split(with: tab) } else { select(tab) }
        }
        scheduleSave()
    }
}

// MARK: - Card

/// The peeked page in a card over the window, with its address and what to do with it.
struct PeekOverlay: View {
    @Environment(BrowserState.self) private var state
    @Environment(AppSettings.self) private var settings
    @Environment(\.accent) private var accent
    let tab: Tab
    @State private var appeared = false

    var body: some View {
        let radius = max(10, CGFloat(settings.theme.cardRadius) + 2)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(appeared ? 0.28 : 0)
                    .contentShape(Rectangle())
                    .onTapGesture { state.closePeek() }

                VStack(spacing: 0) {
                    header
                    Rectangle().fill(.primary.opacity(0.08)).frame(height: 0.5)
                    ZStack {
                        Color(nsColor: .textBackgroundColor)
                        WebStack(
                            webView: tab.webView, radius: 0, animated: false,
                            focus: { state.focusWebView() }
                        )
                    }
                }
                .frame(width: min(geo.size.width - 80, 1100), height: geo.size.height - 70)
                .background(VisualEffect(material: .hudWindow, blending: .withinWindow))
                .clipShape(shape)
                .overlay(shape.strokeBorder(.primary.opacity(0.14), lineWidth: 0.5).allowsHitTesting(false))
                .modifier(CardShadow(cornerRadius: radius, opacity: 0.35, radius: 30, y: 14, hollow: true))
                .scaleEffect(appeared ? 1 : 0.96)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 12)
            }
        }
        .onAppear {
            withAnimation(settings.animationsEnabled ? .spring(response: 0.3, dampingFraction: 0.82) : nil) { appeared = true }
        }
        // Another tab coming to the front (a link in the card that opens one) ends the peek.
        .onChange(of: state.selectedTab?.id) { state.closePeek() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Group {
                if let icon = tab.favicon {
                    Image(nsImage: icon).resizable().interpolation(.high)
                        .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                } else {
                    Image(systemName: "globe").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(tab.displayTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(tab.url?.displayHost ?? "")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if WebAppMode.isActive {
                PeekButton(title: "Open in Tuff", symbol: "arrow.up.forward.square", keys: "⌘↩", prominent: true) { state.openPeekAsTab() }
            } else {
                PeekButton(title: "Split View", symbol: "rectangle.split.2x1", keys: "⇧⌘↩") { state.openPeekAsTab(split: true) }
                PeekButton(title: "Open as Tab", symbol: "arrow.up.forward.square", keys: "⌘↩", prominent: true) { state.openPeekAsTab() }
            }
            IconButton(symbol: "xmark", size: 10, weight: .bold, side: 26, help: "Close  Esc") { state.closePeek() }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 46)
    }
}

private struct PeekButton: View {
    @Environment(\.accent) private var accent
    let title: String
    let symbol: String
    let keys: String
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                Text(title).font(.system(size: 12, weight: .semibold))
                KeyHint(keys, color: prominent ? .white : .primary)
            }
            .padding(.leading, 10)
            .padding(.trailing, 5)
            .frame(height: 28)
            .foregroundStyle(prominent ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(prominent ? AnyShapeStyle(accent) : AnyShapeStyle(.primary.opacity(0.08)))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
    }
}

extension Tab {
    /// Whether `url` is `current` apart from its fragment (a link to a heading on the page).
    static func isSamePage(_ url: URL, as current: URL?) -> Bool {
        guard let current, url.fragment != nil else { return false }
        var a = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var b = URLComponents(url: current, resolvingAgainstBaseURL: false)
        a?.fragment = nil
        b?.fragment = nil
        return a != nil && a?.url == b?.url
    }
}
