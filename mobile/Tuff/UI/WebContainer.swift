import SwiftUI
import WebKit

/// Shows a tab's web view. The page runs under the bottom bar, as in Safari: `obscuredBottom` tells
/// WebKit how much of it the bar covers, so the page can scroll its end clear of it, and the
/// minimum / maximum keep CSS viewport units steady while the bar tucks away.
struct WebContainer: UIViewRepresentable {
    let tab: WebTab
    let obscuredBottom: CGFloat
    let minimumBottom: CGFloat
    let maximumBottom: CGFloat

    func makeUIView(context: Context) -> WebHostView {
        WebHostView()
    }

    func updateUIView(_ host: WebHostView, context: Context) {
        let webView = tab.reader?.view ?? tab.webView
        host.show(webView)
        host.onTouch = { [weak tab] in
            guard let tab, let browser = tab.browser, browser.selectedID != tab.id, browser.isShowing(tab) else { return }
            browser.select(tab)
        }
        let insets = UIEdgeInsets(top: 0, left: 0, bottom: obscuredBottom, right: 0)
        if webView.obscuredContentInsets != insets {
            webView.obscuredContentInsets = insets
            webView.scrollView.verticalScrollIndicatorInsets.bottom = obscuredBottom
            // WebKit lets the page scroll this much further, but the scroll view takes it back without an inset of its own.
            webView.scrollView.contentInset.bottom = obscuredBottom
        }
        webView.setMinimumViewportInset(UIEdgeInsets(top: 0, left: 0, bottom: minimumBottom, right: 0),
                                        maximumViewportInset: UIEdgeInsets(top: 0, left: 0, bottom: maximumBottom, right: 0))
    }
}

/// Holds whichever web view is showing; switching tabs swaps it.
final class WebHostView: UIView {
    private weak var current: WKWebView?
    /// A finger, or a click, came down on the page.
    var onTouch: () -> Void = {}

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let view = super.hitTest(point, with: event)
        if view != nil, event?.type == .touches { DispatchQueue.main.async { self.onTouch() } }
        return view
    }

    func show(_ webView: WKWebView) {
        guard current !== webView || webView.superview !== self else { return }
        // Unless it's in the other pane by now.
        if current?.superview === self { current?.removeFromSuperview() }
        webView.frame = bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(webView)
        current = webView
    }
}
