import SwiftUI
import WebKit

/// Shows a tab's web view. The page runs under the status bar and the bottom bar, as in Safari:
/// `obscuredTop` / `obscuredBottom` tell WebKit how much of it they cover, so the page starts below
/// the status bar and can scroll its end clear of the bar (and its own colour fills both), and the
/// minimum / maximum keep CSS viewport units steady while the bar tucks away.
struct WebContainer: UIViewRepresentable {
    let tab: WebTab
    let obscuredTop: CGFloat
    let obscuredBottom: CGFloat
    let minimumBottom: CGFloat
    let maximumBottom: CGFloat

    func makeUIView(context: Context) -> WebHostView {
        WebHostView()
    }

    func updateUIView(_ host: WebHostView, context: Context) {
        let webView = tab.webView
        host.show(webView)
        let insets = UIEdgeInsets(top: obscuredTop, left: 0, bottom: obscuredBottom, right: 0)
        if webView.obscuredContentInsets != insets {
            webView.obscuredContentInsets = insets
            webView.scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: obscuredTop, left: 0, bottom: obscuredBottom, right: 0)
        }
        webView.setMinimumViewportInset(UIEdgeInsets(top: obscuredTop, left: 0, bottom: minimumBottom, right: 0),
                                        maximumViewportInset: UIEdgeInsets(top: obscuredTop, left: 0, bottom: maximumBottom, right: 0))
    }
}

/// Holds whichever web view is showing; switching tabs swaps it.
final class WebHostView: UIView {
    private weak var current: WKWebView?

    func show(_ webView: WKWebView) {
        guard current !== webView else { return }
        current?.removeFromSuperview()
        webView.frame = bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(webView)
        current = webView
    }
}
